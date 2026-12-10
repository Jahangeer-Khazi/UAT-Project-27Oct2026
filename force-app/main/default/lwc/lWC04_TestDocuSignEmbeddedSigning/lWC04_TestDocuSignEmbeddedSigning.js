import { LightningElement, api , track} from 'lwc';
import { NavigationMixin } from 'lightning/navigation';
import { ShowToastEvent } from 'lightning/platformShowToastEvent';
import sendEnvelope from '@salesforce/apex/EmbeddedSigningController.sendEnvelope';
import getEmbeddedSigningUrl from '@salesforce/apex/EmbeddedSigningController.getEmbeddedSigningUrl';
import getRecipientPreviewUrl from '@salesforce/apex/EmbeddedSigningController.getRecipientPreviewUrl';
import LightningConfirm from 'lightning/confirm';
import getCustomerEmailDetails from '@salesforce/apex/EmbeddedSigningController.getCustomerEmailDetails';
import sendEnvelopeToCustomerEmail from '@salesforce/apex/EmbeddedSigningController.sendEnvelopeToCustomerEmail';
import startPackDownload from '@salesforce/apex/EmbeddedSigningController.startPackDownload';
import getPackDownloadStatus from '@salesforce/apex/EmbeddedSigningController.getPackDownloadStatus';
import getEnvelopeDocuments from '@salesforce/apex/DocuSignDocumentViewerController.getEnvelopeDocuments';
import getDocumentFile from '@salesforce/apex/DocuSignDocumentViewerController.getDocumentFile';

const POLL_INTERVAL_MS = 3000;
const POLL_MAX_ATTEMPTS = 60; // about 3 minutes
 
export default class LWC04_TestDocuSignEmbeddedSigning extends NavigationMixin(LightningElement) {
 

   channel = 'In-App';
   channelPreview = 'Preview';
   @api recordId;   

    @track loadingSpinner = false;
    @track envelopeId;
    @track processingTime;
    @track resultLabel;
    @track statusMessage;
    startTime;

    // View Documents table
    @track documents = [];          // [{ documentId, name, selected }]
    documentsEnvelopeId;
    documentsStatus;
    showDocuments = false;

    isConnected = false;
    connectedCallback() {
        this.isConnected = true;
    }

    disconnectedCallback() {
        // stops any pack-download polling when the user leaves the page
        this.isConnected = false;
    }

    // ---------- Send for Signature (embedded signing session) ----------
    handleClick() {
        this.startProcessing();

        sendEnvelope({ recordId: this.recordId, channel: this.channel })
            .then((envelopeId) => {
                if (!envelopeId) {
                    throw new Error('The DocuSign envelope was not created. Check the System Action logs on the Case.');
                }
                this.envelopeId = envelopeId;
                this.resultLabel = 'Embedded signing session';
                return getEmbeddedSigningUrl({
                    envId: envelopeId,
                    url: window.location.href
                });
            })
            .then((signingUrl) => {
                this.stopProcessing();
                this.openInNewTab(signingUrl, 'DocuSign signing session');
            })
            .catch((error) => this.handleError(error));
    }

    // ---------- Preview Documents (draft, cannot be signed) ----------
    handlePreviewClick() {
        this.startProcessing();

        sendEnvelope({ recordId: this.recordId, channel: this.channelPreview })
            .then((envelopeId) => {
                if (!envelopeId) {
                    throw new Error('The DocuSign envelope was not created. Check the System Action logs on the Case.');
                }
                this.envelopeId = envelopeId;
                this.resultLabel = 'Preview (draft, not sent)';
                return getRecipientPreviewUrl({
                    envId: envelopeId,
                    url: window.location.href
                });
            })
            .then((previewUrl) => {
                this.stopProcessing();
                this.openInNewTab(previewUrl, 'DocuSign preview');
            })
            .catch((error) => this.handleError(error));
    }

    // ---------- Send to Customer by Email ----------
    async handleSendEmail() {
        let customer;
        try {
            this.loadingSpinner = true;
            customer = await getCustomerEmailDetails({ recordId: this.recordId });
        } catch (error) {
            this.handleError(error);
            return;
        }
        this.loadingSpinner = false;

        if (!customer || !customer.email) {
            this.showToast('No customer email', 'The customer has no email address on this Case. Add it before sending.', 'error');
            return;
        }

        const confirmed = await LightningConfirm.open({
            label: 'Send documents to customer',
            message: `DocuSign will email the full loan document pack to ${customer.name || 'the customer'} at ${customer.email} for signing. Continue?`,
            theme: 'warning'
        });
        if (!confirmed) {
            return;
        }

        this.startProcessing();
        try {
            const envelopeId = await sendEnvelopeToCustomerEmail({ recordId: this.recordId });
            if (!envelopeId) {
                throw new Error('The DocuSign envelope could not be sent. Check the System Action logs on the Case.');
            }
            this.envelopeId = envelopeId;
            this.resultLabel = `Sent by email to ${customer.email}`;
            this.stopProcessing();
            this.showToast('Documents sent', `DocuSign has emailed the loan documents to ${customer.email}.`, 'success');
        } catch (error) {
            this.handleError(error);
        }
    }

    // ---------- Download Pack (unsigned, with pre-filled values) ----------
    async handleDownloadPack() {
        this.startProcessing();
        this.statusMessage = 'Preparing documents... this can take up to a minute.';
        try {
            const started = await startPackDownload({ recordId: this.recordId });
            this.envelopeId = started.envelopeId;
            //this.resultLabel = 'Unsigned loan pack';

            const result = await this.waitForPack(started.jobId);
            this.stopProcessing();
            this.downloadFile(result.contentDocumentId);
            this.showToast('Documents ready', `${result.title} is downloading and has been saved to the Case Files.`, 'success');
        } catch (error) {
            this.handleError(error);
        }
    }

    async waitForPack(jobId) {
        for (let attempt = 0; attempt < POLL_MAX_ATTEMPTS; attempt++) {
            if (!this.isConnected) {
                throw new Error('Download stopped because the page was closed. The file will still be saved to the Case Files.');
            }
            // eslint-disable-next-line no-await-in-loop
            await this.wait(POLL_INTERVAL_MS);
            // eslint-disable-next-line no-await-in-loop
            const result = await getPackDownloadStatus({ jobId, recordId: this.recordId });
            if (result.status === 'Ready') {
                return result;
            }
            if (result.status === 'Failed') {
                throw new Error(result.message || 'The documents could not be downloaded.');
            }
        }
        throw new Error('The documents are taking longer than expected. When ready, they will appear in the Case Files.');
    }

    wait(ms) {
        // eslint-disable-next-line @lwc/lwc/no-async-operation
        return new Promise((resolve) => setTimeout(resolve, ms));
    }

    downloadFile(contentDocumentId) {
        this[NavigationMixin.Navigate]({
            type: 'standard__webPage',
            attributes: { url: `/sfc/servlet.shepherd/document/download/${contentDocumentId}` }
        }, false);
    }

    // ---------- View Documents (one row per document of the latest sent envelope) ----------
    async handleViewDocuments() {
        this.startProcessing();
        this.showDocuments = false;
        this.documents = [];
        this.statusMessage = 'Loading the documents from DocuSign...';
        try {
            const result = await getEnvelopeDocuments({ recordId: this.recordId });
            this.stopProcessing();
            this.documentsEnvelopeId = result.envelopeId;
            this.documentsStatus = result.status;
            this.documents = (result.documents || []).map((d) => ({ ...d, selected: false }));
            this.showDocuments = true;
        } catch (error) {
            this.handleError(error);
        }
    }

    closeDocuments() {
        if (this.isBusy) {
            return; // a document is being fetched
        }
        this.showDocuments = false;
        this.documents = [];
    }

    handleModalKeydown(event) {
        if (event.key === 'Escape') {
            this.closeDocuments();
        }
    }

    get documentRows() {
        return this.documents.map((d, index) => ({
            ...d,
            serialNo: index + 1,
            actionsDisabled: !d.selected || this.isBusy
        }));
    }

    get hasDocuments() {
        return this.documents.length > 0;
    }

    handleDocumentSelect(event) {
        const documentId = event.target.dataset.id;
        const checked = event.target.checked;
        this.documents = this.documents.map((d) => (d.documentId === documentId ? { ...d, selected: checked } : d));
    }

    handleDocumentPreview(event) {
        this.openDocument(event.target.dataset.id, 'preview');
    }

    handleDocumentDownload(event) {
        this.openDocument(event.target.dataset.id, 'download');
    }

    async openDocument(documentId, mode) {
        const doc = this.documents.find((d) => d.documentId === documentId);
        if (!doc || !doc.selected) {
            this.showToast('Select the document', 'Tick the checkbox of the document first.', 'warning');
            return;
        }
        this.loadingSpinner = true;
        this.statusMessage = `Getting "${doc.name}" from DocuSign...`;
        try {
            const file = await getDocumentFile({
                recordId: this.recordId,
                envelopeId: this.documentsEnvelopeId,
                documentId: doc.documentId,
                documentName: doc.name
            });
            this.loadingSpinner = false;
            this.statusMessage = null;
            if (mode === 'preview') {
                this.previewFile(file.contentDocumentId);
            } else {
                this.downloadFile(file.contentDocumentId);
                this.showToast('Downloading', `${doc.name} is downloading to your computer.`, 'success');
            }
        } catch (error) {
            this.handleError(error);
        }
    }

    previewFile(contentDocumentId) {
        this[NavigationMixin.Navigate]({
            type: 'standard__namedPage',
            attributes: { pageName: 'filePreview' },
            state: { selectedRecordId: contentDocumentId }
        });
    }

    // ---------- helpers ----------
    openInNewTab(url, description) {
        const newWindow = window.open(url, '_blank');
        if (newWindow) {
            newWindow.focus();
        } else {
            this.showToast('Pop-up blocked', `Allow pop-ups for Salesforce to open the ${description}.`, 'warning');
        }
    }

    get isBusy() {
        return this.loadingSpinner;
    }

    startProcessing() {
        this.loadingSpinner = true;
        this.envelopeId = null;
        this.processingTime = null;
        this.resultLabel = null;
        this.statusMessage = null;
        this.startTime = performance.now();
    }

    stopProcessing() {
        this.processingTime = ((performance.now() - this.startTime) / 1000).toFixed(2);
        this.loadingSpinner = false;
        this.statusMessage = null;
    }

    handleError(error) {
        this.loadingSpinner = false;
        this.statusMessage = null;
        const message = (error && error.body && error.body.message) || (error && error.message) || 'Unknown error';
        console.error('DocuSign error:', error);
        this.showToast('DocuSign error', message, 'error');
    }

    showToast(title, message, variant) {
        this.dispatchEvent(new ShowToastEvent({ title, message, variant }));
    }
}
