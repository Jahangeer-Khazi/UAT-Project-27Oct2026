import { LightningElement, api, track } from 'lwc';
import { NavigationMixin } from 'lightning/navigation';
import { ShowToastEvent } from 'lightning/platformShowToastEvent';
import { CloseActionScreenEvent } from 'lightning/actions';
import { loadScript } from 'lightning/platformResourceLoader';
import PDF_LIB from '@salesforce/resourceUrl/pdfMergeLibrary'; // pdf-lib, already used by documentPreviewAndDownload
import getSignedDocuments from '@salesforce/apex/DocuSignDocumentViewerController.getSignedDocuments';
import getSignedFileContent from '@salesforce/apex/DocuSignDocumentViewerController.getSignedFileContent';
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
 * Same functionality as the "View Documents" button of lWC04_TestDocuSignEmbeddedSigning:
 * the documents the customer has signed (files on the Case, latest signing, in the envelope's order),
 * Preview / Download of one document, and Preview All / Download All of all documents as one PDF.
 */
export default class NewLoanDocusignDocs extends NavigationMixin(LightningElement) {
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
    // [{ key, documentId (ContentDocumentId), name, receivedOn, selected }] plus ONE Manager's Cheque group entry:
    // { key: MANAGER_CHEQUE_KEY, isGroup: true, documentId (cheque 1), name, receivedOn, selected, expanded,
    //   children: [{ key, documentId, name, fileName, receivedOn, selected }] }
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
        this.statusMessage = 'Loading the signed documents...';
        try {
            const result = await getSignedDocuments({ recordId: this.recordId });
            this.documentsEnvelopeId = result.envelopeId;
            this.documentsStatus = result.status;
            this.documentsCaseNumber = result.caseNumber;
            this.documents = this.buildDocumentEntries(result.documents || []);
            this.documentsNotice = this.signedNotice(result);
            this.loadingSpinner = false;
            this.statusMessage = null;
        } catch (error) {
            this.handleError(error);
        }
    }

    // Message shown when there is no signed document to list
    signedNotice(result) {
        if (!result.hasEnvelope) {
            return 'No DocuSign documents have been sent to the customer for this Case yet.';
        }
        if (!result.signed) {
            return `The customer has not signed the documents yet (DocuSign status: ${result.status}). `
                + 'The signed documents will be shown here once the customer completes the signing.';
        }
        if (!result.documents || result.documents.length === 0) {
            return 'The customer has signed the documents, but they have not been received in CRM yet. '
                + 'Please try again in a few minutes.';
        }
        return null;
    }

    // Groups the Manager's Cheque pages (one file per cheque) into one entry, at the first cheque's position
    buildDocumentEntries(documents) {
        const entries = [];
        let group = null;
        documents.forEach((d) => {
            if (MANAGER_CHEQUE_PATTERN.test(d.name || '')) {
                if (!group) {
                    group = {
                        key: MANAGER_CHEQUE_KEY,
                        isGroup: true,
                        documentId: d.contentDocumentId,
                        name: MANAGER_CHEQUE_NAME,
                        receivedOn: d.receivedOn,
                        selected: false,
                        expanded: false,
                        children: []
                    };
                    entries.push(group);
                }
                group.children.push({ documentId: d.contentDocumentId, receivedOn: d.receivedOn });
            } else {
                entries.push({
                    key: d.contentDocumentId,
                    documentId: d.contentDocumentId,
                    name: d.name,
                    receivedOn: d.receivedOn,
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
                receivedOn: c.receivedOn,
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

    // The signed document is a Salesforce file on the Case: open it directly
    openDocument(documentId, mode) {
        const doc = this.findDocument(documentId);
        if (!doc || !doc.selected) {
            this.showToast('Select the document', 'Tick the checkbox of the document first.', 'warning');
            return;
        }
        if (mode === 'preview') {
            this.previewInViewer(doc);
        } else {
            this[NavigationMixin.Navigate]({
                type: 'standard__webPage',
                attributes: { url: `/sfc/servlet.shepherd/document/download/${doc.documentId}` }
            }, false);
            this.showToast('Downloading', `${doc.name} is downloading to your computer.`, 'success');
        }
    }

    /**
     * Preview of one document in the same full-screen viewer as Preview All. Salesforce's own file preview opens
     * BEHIND the quick action window, which then covers part of the document.
     * The viewer shows a copy with the document name as its PDF title; its Download saves the original signed file.
     * A file too large to load here (see getSignedFileContent) opens in Salesforce's file preview instead.
     */
    async previewInViewer(doc) {
        this.loadingSpinner = true;
        this.statusMessage = `Opening ${doc.name}...`;
        let bytes;
        try {
            const base64 = await getSignedFileContent({ recordId: this.recordId, contentDocumentId: doc.documentId });
            bytes = Uint8Array.from(atob(base64), (c) => c.charCodeAt(0));
        } catch (error) {
            const message = (error && error.body && error.body.message) || '';
            if (message.includes('too large')) {
                this.loadingSpinner = false;
                this.statusMessage = null;
                this.openStandardPreview(doc.documentId);
            } else {
                this.handleError(error);
            }
            return;
        }
        const original = new Blob([bytes], { type: 'application/pdf' });
        const shown = await this.copyWithTitle(bytes, doc.name);
        this.loadingSpinner = false;
        this.statusMessage = null;
        await PdfViewer.open({
            size: 'full',
            label: doc.name,
            description: 'Signed by the customer',
            pdfBlob: shown || original,
            downloadBlob: original,
            fileName: `${doc.name}.pdf`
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

    openStandardPreview(contentDocumentId) {
        this[NavigationMixin.Navigate]({
            type: 'standard__namedPage',
            attributes: { pageName: 'filePreview' },
            state: { selectedRecordId: contentDocumentId }
        });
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
        return `Signed Documents${this.documentsCaseNumber ? ' - ' + this.documentsCaseNumber : ''}.pdf`;
    }

    async handlePreviewAll() {
        const pdf = await this.buildCombinedPdf();
        if (pdf) {
            // Full-screen Salesforce modal, opened above the quick action window
            await PdfViewer.open({
                size: 'full',
                label: this.combinedFileName,
                description: `${pdf.count} signed ${pdf.count === 1 ? 'document' : 'documents'} · ${pdf.pages} pages`,
                pdfBlob: pdf.blob,
                fileName: this.combinedFileName
            });
        }
    }

    async handleDownloadAll() {
        const pdf = await this.buildCombinedPdf();
        if (pdf) {
            PdfViewer.saveBlob(pdf.blob, this.combinedFileName);
            this.showToast('Downloading', `${this.combinedFileName} (${pdf.count} documents) is downloading to your computer.`, 'success');
        }
    }

    /**
     * Joins the ticked documents, in table order, into one PDF in the browser (pdf-lib).
     * Each file's content comes from Apex, one file per call. A file that cannot be added is left out and named
     * in a warning; nothing is returned when no file could be added.
     * @returns {Promise<{blob: Blob, count: number, pages: number}|null>}
     */
    async buildCombinedPdf() {
        const files = this.selectedFiles;
        if (files.length === 0) {
            this.showToast('Select documents', 'Tick the documents to put in the PDF first.', 'warning');
            return null;
        }
        this.loadingSpinner = true;
        const skipped = [];
        let added = 0;
        try {
            await this.loadPdfLib();
            const combined = await this.pdfLib.PDFDocument.create();
            for (let i = 0; i < files.length; i++) {
                const file = files[i];
                this.statusMessage = `Adding document ${i + 1} of ${files.length}: ${file.name}...`;
                try {
                    const base64 = await getSignedFileContent({ recordId: this.recordId, contentDocumentId: file.documentId });
                    const bytes = Uint8Array.from(atob(base64), (c) => c.charCodeAt(0));
                    const source = await this.pdfLib.PDFDocument.load(bytes, { ignoreEncryption: true });
                    const pages = await combined.copyPages(source, source.getPageIndices());
                    pages.forEach((page) => combined.addPage(page));
                    added++;
                } catch (error) {
                    console.error(`Could not add ${file.name} to the combined PDF`, error);
                    skipped.push((error && error.body && error.body.message) || file.name);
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
            return { blob: new Blob([pdfBytes], { type: 'application/pdf' }), count: added, pages: combined.getPageCount() };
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
