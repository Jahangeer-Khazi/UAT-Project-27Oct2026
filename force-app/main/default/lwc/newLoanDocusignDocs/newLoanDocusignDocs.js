import { LightningElement, api, track } from 'lwc';
import { ShowToastEvent } from 'lightning/platformShowToastEvent';
import { CloseActionScreenEvent } from 'lightning/actions';
import { loadScript } from 'lightning/platformResourceLoader';
import PDF_LIB from '@salesforce/resourceUrl/pdfMergeLibrary'; // pdf-lib, already used by documentPreviewAndDownload
import getDocumentsForSigning from '@salesforce/apex/DocuSignDocumentViewerController.getDocumentsForSigning';
import getEnvelopeDocumentContent from '@salesforce/apex/DocuSignDocumentViewerController.getEnvelopeDocumentContent';
import logDocumentsDownloaded from '@salesforce/apex/DocuSignDocumentViewerController.logDocumentsDownloaded';
import PdfViewer from 'c/newLoanDocusignDocsPdfViewer';

// All Manager's Cheque pages are shown as ONE row (ila and Alburaq file names)
const MANAGER_CHEQUE_PATTERN = /manager['’]?s[\s_]+cheque/i;
const MANAGER_CHEQUE_KEY = 'manager-cheque-group';
const MANAGER_CHEQUE_NAME = "Manager's Cheque";

// The quick action window is narrow by default: make it wide enough for the table while it is open
const WIDE_ACTION_STYLE = `
    .uiModal--horizontalForm .modal-container,
    .uiModal .modal-container.slds-modal__container {
        width: 80% !important;
        max-width: 80rem !important;
    }`;

/**
 * "Generate Documents" quick action on the loan Case (Case.Generate_Documents).
 * While the Case's latest DocuSign envelope is Sent or Delivered (not signed yet): the envelope's documents, read
 * from DocuSign with the customer's details filled in, so staff can print them for a customer (e.g. VIP) who signs
 * by hand at the branch. Preview / Download of one document, and Preview All / Download All of all documents as one
 * PDF. A Completed envelope (already signed in DocuSign) or no envelope shows a message only.
 * Every download (Download, Download All, or Download in the viewer) first creates one Customer_Pages_Audit_Trail__c
 * record per document (User Action = Downloaded); the file is saved only once that has worked.
 */
export default class NewLoanDocusignDocs extends LightningElement {
    _recordId;
    loaded = false;

    // Quick actions can set recordId after connectedCallback: load the documents as soon as it is known
    @api
    get recordId() {
        return this._recordId;
    }
    set recordId(value) {
        this._recordId = value;
        if (value && !this.loaded) {
            this.loaded = true;
            this.loadDocuments();
        }
    }

    @track loadingSpinner = false;
    statusMessage;
    // [{ key, documentId (DocuSign document id), name, sentOn, selected }] plus ONE Manager's Cheque group entry:
    // { key: MANAGER_CHEQUE_KEY, isGroup: true, documentId (cheque 1), name, sentOn, selected, expanded,
    //   children: [{ key, documentId, name, fileName, sentOn, selected }] }
    @track documents = [];
    documentsEnvelopeId;
    documentsStatus;
    documentsNotice;
    documentsCaseNumber;
    pdfLib; // window.PDFLib once the static resource is loaded
    styleAdded = false;

    renderedCallback() {
        if (!this.styleAdded) {
            const holder = this.template.querySelector('.docs-body');
            if (holder) {
                const style = document.createElement('style');
                style.innerText = WIDE_ACTION_STYLE;
                holder.appendChild(style);
                this.styleAdded = true;
            }
        }
    }

    // ---------- loading ----------
    async loadDocuments() {
        this.loadingSpinner = true;
        this.statusMessage = 'Loading the documents from DocuSign...';
        try {
            const result = await getDocumentsForSigning({ recordId: this.recordId });
            this.documentsEnvelopeId = result.envelopeId;
            this.documentsStatus = result.status;
            this.documentsCaseNumber = result.caseNumber;
            this.documents = this.buildDocumentEntries(result.documents || [], result.sentOn);
            this.documentsNotice = this.forSigningNotice(result);
            this.loadingSpinner = false;
            this.statusMessage = null;
        } catch (error) {
            this.handleError(error);
        }
    }

    // Message shown when there is no document to list
    forSigningNotice(result) {
        if (!result.hasEnvelope) {
            return 'No DocuSign documents have been sent to the customer for this Case yet.';
        }
        if (!result.forSigning) {
            return `The customer has already signed these documents in DocuSign (status: ${result.status}). `
                + 'Documents for signing by hand are shown only while the envelope is Sent or Delivered.';
        }
        if (!result.documents || result.documents.length === 0) {
            return 'The DocuSign envelope of this Case has no documents.';
        }
        return null;
    }

    // Groups the Manager's Cheque pages (one document per cheque) into one entry, at the first cheque's position.
    // sentOn: when the envelope was sent to the customer (the same for every document).
    buildDocumentEntries(documents, sentOn) {
        const entries = [];
        let group = null;
        documents.forEach((d) => {
            if (MANAGER_CHEQUE_PATTERN.test(d.name || '')) {
                if (!group) {
                    group = {
                        key: MANAGER_CHEQUE_KEY,
                        isGroup: true,
                        documentId: d.documentId,
                        name: MANAGER_CHEQUE_NAME,
                        sentOn,
                        selected: false,
                        expanded: false,
                        children: []
                    };
                    entries.push(group);
                }
                group.children.push({ documentId: d.documentId });
            } else {
                entries.push({
                    key: d.documentId,
                    documentId: d.documentId,
                    name: d.name,
                    sentOn,
                    selected: false
                });
            }
        });
        if (group) {
            const total = group.children.length;
            group.children = group.children.map((c, i) => ({
                key: `cheque-${c.documentId}`,
                documentId: c.documentId,
                name: `Cheque ${i + 1} of ${total}`,
                fileName: `${MANAGER_CHEQUE_NAME} ${i + 1} of ${total}`,
                sentOn,
                selected: false
            }));
        }
        return entries;
    }

    // ---------- table ----------
    get documentRows() {
        const rows = [];
        this.documents.forEach((d, index) => {
            const actionsDisabled = !d.selected || this.isBusy;
            if (d.isGroup) {
                const total = d.children.length;
                rows.push({
                    ...d,
                    serialNo: index + 1,
                    rowClass: 'slds-hint-parent',
                    actionsDisabled,
                    pageLabel: total === 1 ? '1 page' : `${total} pages`,
                    chevronIcon: d.expanded ? 'utility:chevrondown' : 'utility:chevronright',
                    chevronLabel: d.expanded ? 'Hide the cheque pages' : 'Show each cheque page',
                    actionTitle: `Opens Cheque 1 of ${total}. Expand the row to see each cheque.`
                });
                if (d.expanded) {
                    d.children.forEach((c) => {
                        rows.push({ ...c, isChild: true, actionsDisabled: !c.selected || this.isBusy });
                    });
                }
            } else {
                rows.push({ ...d, serialNo: index + 1, rowClass: 'slds-hint-parent', actionsDisabled, actionTitle: null });
            }
        });
        return rows;
    }

    get hasEnvelope() {
        return !!this.documentsEnvelopeId;
    }

    // Message box: green for a Completed envelope (already signed), orange warning otherwise
    get isSignedNotice() {
        return this.documentsStatus === 'Completed';
    }

    get noticeClass() {
        return this.isSignedNotice ? 'docs-notice docs-notice_signed' : 'docs-notice';
    }

    // Envelope status pill: green for Completed, amber for Sent / Delivered (waiting for signing)
    get statusBadgeClass() {
        if (this.documentsStatus === 'Completed') {
            return 'docs-status docs-status_completed';
        }
        return this.documentsStatus === 'Sent' || this.documentsStatus === 'Delivered'
            ? 'docs-status docs-status_waiting' : 'docs-status';
    }

    get hasDocuments() {
        return this.documents.length > 0;
    }

    get allSelected() {
        return this.documents.length > 0 && this.documents.every((d) => d.selected);
    }

    get isBusy() {
        return this.loadingSpinner;
    }

    get chequeGroup() {
        return this.documents.find((d) => d.isGroup);
    }

    get selectionSummary() {
        const count = this.documents.filter((d) => d.selected).length;
        const group = this.chequeGroup;
        const chequesTicked = group ? group.children.filter((c) => c.selected).length : 0;
        let summary = count === 1 ? '1 document selected' : `${count} documents selected`;
        if (count === 0) {
            summary = 'No documents selected';
        }
        if (group && chequesTicked > 0) {
            summary += ` · ${chequesTicked} of ${group.children.length} Manager's Cheques selected`;
        }
        return summary;
    }

    // ---------- tick boxes ----------
    // Ticking / unticking the Manager's Cheque row ticks / unticks every cheque page
    handleDocumentSelect(event) {
        const key = event.target.dataset.key;
        const checked = event.target.checked;
        this.documents = this.documents.map((d) => (d.key === key ? this.withSelection(d, checked) : d));
    }

    // One cheque page; the group row shows as ticked when all cheque pages are ticked
    handleChequeSelect(event) {
        const key = event.target.dataset.key;
        const checked = event.target.checked;
        this.documents = this.documents.map((d) => {
            if (!d.isGroup) {
                return d;
            }
            const children = d.children.map((c) => (c.key === key ? { ...c, selected: checked } : c));
            return { ...d, children, selected: children.every((c) => c.selected) };
        });
    }

    handleSelectAll(event) {
        const checked = event.target.checked;
        this.documents = this.documents.map((d) => this.withSelection(d, checked));
    }

    withSelection(entry, checked) {
        if (entry.isGroup) {
            return { ...entry, selected: checked, children: entry.children.map((c) => ({ ...c, selected: checked })) };
        }
        return { ...entry, selected: checked };
    }

    handleToggleGroup() {
        this.documents = this.documents.map((d) => (d.isGroup ? { ...d, expanded: !d.expanded } : d));
    }

    // ---------- Preview / Download of one document ----------
    handleDocumentPreview(event) {
        this.openDocument(event.target.dataset.id, 'preview');
    }

    handleDocumentDownload(event) {
        this.openDocument(event.target.dataset.id, 'download');
    }

    // The document (or one cheque page) with this file id, and whether its row is ticked
    findDocument(documentId) {
        for (const d of this.documents) {
            if (d.isGroup) {
                const page = d.children.find((c) => c.documentId === documentId);
                if (page) {
                    return { documentId, name: page.fileName, selected: page.selected };
                }
            } else if (d.documentId === documentId) {
                return d;
            }
        }
        return null;
    }

    // The document is read from DocuSign (Apex), then shown or saved in the browser
    openDocument(documentId, mode) {
        const doc = this.findDocument(documentId);
        if (!doc || !doc.selected) {
            this.showToast('Select the document', 'Tick the checkbox of the document first.', 'warning');
            return;
        }
        if (mode === 'preview') {
            this.previewInViewer(doc);
        } else {
            this.downloadDocument(doc);
        }
    }

    // One document from DocuSign as PDF bytes (one Apex call)
    async fetchDocumentBytes(documentId) {
        const base64 = await getEnvelopeDocumentContent({
            recordId: this.recordId, envelopeId: this.documentsEnvelopeId, documentId
        });
        return Uint8Array.from(atob(base64), (c) => c.charCodeAt(0));
    }

    async downloadDocument(doc) {
        this.loadingSpinner = true;
        this.statusMessage = `Downloading ${doc.name}...`;
        try {
            const bytes = await this.fetchDocumentBytes(doc.documentId);
            this.statusMessage = 'Recording the download...';
            await logDocumentsDownloaded({ recordId: this.recordId, fileNames: [doc.name] });
            this.loadingSpinner = false;
            this.statusMessage = null;
            PdfViewer.saveBlob(new Blob([bytes], { type: 'application/pdf' }), `${doc.name}.pdf`);
            this.showToast('Downloading', `${doc.name} is downloading to your computer.`, 'success');
        } catch (error) {
            this.handleError(error);
        }
    }

    /**
     * Preview of one document in the same full-screen viewer as Preview All (above the quick action window).
     * The viewer shows a copy with the document name as its PDF title; its Download saves the document as DocuSign
     * returned it.
     */
    async previewInViewer(doc) {
        this.loadingSpinner = true;
        this.statusMessage = `Opening ${doc.name}...`;
        let bytes;
        try {
            bytes = await this.fetchDocumentBytes(doc.documentId);
        } catch (error) {
            this.handleError(error);
            return;
        }
        const original = new Blob([bytes], { type: 'application/pdf' });
        const shown = await this.copyWithTitle(bytes, doc.name);
        this.loadingSpinner = false;
        this.statusMessage = null;
        await PdfViewer.open({
            size: 'full',
            label: doc.name,
            description: 'For signing by hand · not signed yet',
            pdfBlob: shown || original,
            downloadBlob: original,
            fileName: `${doc.name}.pdf`,
            beforeDownload: () => this.recordDownload([doc.name])
        });
    }

    // A copy of the PDF whose title is the document name (otherwise the viewer bar can show a random id);
    // null if it cannot be made, and the original is shown instead
    async copyWithTitle(bytes, title) {
        try {
            await this.loadPdfLib();
            const pdf = await this.pdfLib.PDFDocument.load(bytes, { ignoreEncryption: true });
            pdf.setTitle(title, { showInWindowTitleBar: true });
            return new Blob([await pdf.save()], { type: 'application/pdf' });
        } catch (error) {
            console.warn(`Showing ${title} without a title`, error);
            return null;
        }
    }

    /**
     * Audit of a download from the viewer: one Customer_Pages_Audit_Trail__c record per document.
     * @returns {Promise<boolean>} true when recorded (the file may be saved); false after an error toast
     */
    async recordDownload(fileNames) {
        try {
            await logDocumentsDownloaded({ recordId: this.recordId, fileNames });
            return true;
        } catch (error) {
            this.handleError(error);
            return false;
        }
    }

    async loadPdfLib() {
        if (!this.pdfLib) {
            this.statusMessage = 'Loading the PDF tools...';
            await loadScript(this, PDF_LIB);
            this.pdfLib = window.PDFLib;
        }
    }

    // ---------- Preview All / Download All ----------
    // All documents in table order; cheque pages in cheque order
    get selectedFiles() {
        const files = [];
        this.documents.forEach((d) => {
            if (d.isGroup) {
                d.children.filter((c) => c.selected).forEach((c) => files.push({ documentId: c.documentId, name: c.fileName }));
            } else if (d.selected) {
                files.push({ documentId: d.documentId, name: d.name });
            }
        });
        return files;
    }

    get combineDisabled() {
        return this.isBusy || !this.allSelected;
    }

    get combinedFileName() {
        return `Documents for Signing${this.documentsCaseNumber ? ' - ' + this.documentsCaseNumber : ''}.pdf`;
    }

    async handlePreviewAll() {
        const pdf = await this.buildCombinedPdf();
        if (pdf) {
            // Full-screen Salesforce modal, opened above the quick action window
            await PdfViewer.open({
                size: 'full',
                label: this.combinedFileName,
                description: `${pdf.count} ${pdf.count === 1 ? 'document' : 'documents'} for signing · ${pdf.pages} pages`,
                pdfBlob: pdf.blob,
                fileName: this.combinedFileName,
                beforeDownload: () => this.recordDownload(pdf.names)
            });
        }
    }

    async handleDownloadAll() {
        const pdf = await this.buildCombinedPdf();
        if (pdf) {
            // One audit record per document in the PDF; nothing is saved if this fails
            this.loadingSpinner = true;
            this.statusMessage = 'Recording the download...';
            const recorded = await this.recordDownload(pdf.names);
            this.loadingSpinner = false;
            this.statusMessage = null;
            if (!recorded) {
                return;
            }
            PdfViewer.saveBlob(pdf.blob, this.combinedFileName);
            this.showToast('Downloading', `${this.combinedFileName} (${pdf.count} documents) is downloading to your computer.`, 'success');
        }
    }

    /**
     * Joins the ticked documents, in table order, into one PDF in the browser (pdf-lib).
     * Each file's content comes from Apex, one file per call. A file that cannot be added is left out and named
     * in a warning; nothing is returned when no file could be added.
     * names: the documents that are in the PDF (for the download audit).
     * @returns {Promise<{blob: Blob, count: number, pages: number, names: string[]}|null>}
     */
    async buildCombinedPdf() {
        const files = this.selectedFiles;
        if (files.length === 0) {
            this.showToast('Select documents', 'Tick the documents to put in the PDF first.', 'warning');
            return null;
        }
        this.loadingSpinner = true;
        const skipped = [];
        const names = [];
        let added = 0;
        try {
            await this.loadPdfLib();
            const combined = await this.pdfLib.PDFDocument.create();
            for (let i = 0; i < files.length; i++) {
                const file = files[i];
                this.statusMessage = `Adding document ${i + 1} of ${files.length}: ${file.name}...`;
                try {
                    const bytes = await this.fetchDocumentBytes(file.documentId);
                    const source = await this.pdfLib.PDFDocument.load(bytes, { ignoreEncryption: true });
                    const pages = await combined.copyPages(source, source.getPageIndices());
                    pages.forEach((page) => combined.addPage(page));
                    added++;
                    names.push(file.name);
                } catch (error) {
                    console.error(`Could not add ${file.name} to the combined PDF`, error);
                    skipped.push(`${file.name}: ${(error && error.body && error.body.message) || 'could not be read.'}`);
                }
            }
            if (added === 0) {
                throw new Error(`None of the documents could be added to the PDF. ${skipped.join(' ')}`);
            }
            this.statusMessage = 'Creating the PDF...';
            // Title shown by the PDF viewer (otherwise it shows the random id of the temporary browser link)
            combined.setTitle(this.combinedFileName.replace(/\.pdf$/i, ''), { showInWindowTitleBar: true });
            const pdfBytes = await combined.save();
            this.loadingSpinner = false;
            this.statusMessage = null;
            if (skipped.length > 0) {
                this.dispatchEvent(new ShowToastEvent({
                    title: `${skipped.length} ${skipped.length === 1 ? 'document was' : 'documents were'} left out of the PDF`,
                    message: skipped.join(' '),
                    variant: 'warning',
                    mode: 'sticky'
                }));
            }
            return { blob: new Blob([pdfBytes], { type: 'application/pdf' }), count: added, pages: combined.getPageCount(), names };
        } catch (error) {
            this.handleError(error);
            return null;
        }
    }

    // ---------- helpers ----------
    handleClose() {
        this.dispatchEvent(new CloseActionScreenEvent());
    }

    handleError(error) {
        this.loadingSpinner = false;
        this.statusMessage = null;
        const message = (error && error.body && error.body.message) || (error && error.message) || 'Unknown error';
        console.error('DocuSign documents error:', error);
        this.showToast('Error', message, 'error');
    }

    showToast(title, message, variant) {
        this.dispatchEvent(new ShowToastEvent({ title, message, variant }));
    }
}
